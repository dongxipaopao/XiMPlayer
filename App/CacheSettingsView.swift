import SwiftUI
import TVCore

struct CacheSettingsView: View {
    @State private var summary = MediaCache.shared.summary()
    @State private var confirmsClear = false
    @State private var clearing = false
    @AppStorage(StreamCacheSetting.key) private var videoCacheGB = 2
    var body: some View {
        SettingsPage(title: L10n.text("Local Cache"), symbol: "internaldrive") {
            SettingsGroup(title: L10n.text("Cached Content"), footer: L10n.text("Artwork is kept for 30 days and episode lists for 6 hours, up to 256 MB. History titles are prioritized. Only the latest 20 successful work address mappings are retained.")) {
                SettingsRow(symbol: "internaldrive", tint: Brand.cyan, title: ByteCountFormatter.string(fromByteCount: Int64(summary.bytes), countStyle: .file))
                SettingsRow(symbol: "photo", tint: .orange, title: L10n.text("Artwork: %lld", summary.artwork))
                SettingsRow(symbol: "list.bullet", tint: .purple, title: L10n.text("Episode lists: %lld", summary.catalogs))
                SettingsRow(symbol: "link", tint: .gray, title: L10n.text("Recent work mappings: %lld / 20", summary.lookups))
            }
            SettingsGroup(title: L10n.text("Video Read-Ahead"), footer: L10n.text("While a cloud video plays, the app reads further ahead than memory holds and keeps it on this device's disk, up to this size. It is temporary: it is emptied when playback ends, and the system may clear it sooner. Never more than half of the free space.")) {
                Picker(selection: $videoCacheGB) {
                    ForEach(StreamCacheSetting.choices, id: \.self) { Text($0 == 0 ? L10n.text("Off") : "\($0) GB").tag($0) }
                } label: {
                    #if os(tvOS)
                    Label(L10n.text("Max Video Cache"), systemImage: "internaldrive")
                    #else
                    FormLabel(symbol: "internaldrive", tint: Brand.cyan, title: L10n.text("Max Video Cache"))
                    #endif
                }
                .accessibilityIdentifier("cache.videoReadAhead")
            }
            SettingsGroup(footer: L10n.text("Clears artwork, episode lists and address mappings. Playback history, subscriptions, pinned sources and skip settings are kept.")) {
                SettingsActionRow(title: L10n.text(clearing ? "Clearing…" : "Clear local cache"), destructive: true) { confirmsClear = true }
                    .disabled(clearing).accessibilityIdentifier("cache.clear")
            }
        }
        .task { summary = await Task.detached { MediaCache.shared.summary() }.value }
        .confirmationDialog(L10n.text("Clear all local cached content?"), isPresented: $confirmsClear, titleVisibility: .visible) {
            Button(L10n.text("Clear local cache"), role: .destructive) {
                clearing = true
                Task {
                    await Task.detached { MediaCache.shared.clear(); URLCache.shared.removeAllCachedResponses() }.value
                    summary = MediaCache.shared.summary(); clearing = false
                }
            }.accessibilityIdentifier("cache.confirmClear")
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
    }
}

#if !os(tvOS)
import SwiftUI
import TVCore

/// The player's channel list (#1010): the list the live channel was picked from, to switch channels without leaving the
/// player, and the channel's lines (#679) when it has several. `label` is the button's face in its row's style.
struct PlayerChannelsButton<Label: View>: View {
    let channel: Channel
    let session: PlaybackSession
    @Binding var isPresented: Bool
    @ViewBuilder let label: () -> Label
    @Environment(Store.self) private var store

    var body: some View {
        if PlayerChannelsSheet.offered(for: channel, session: session, in: store) {
            Button(action: { isPresented = true }, label: label)
                .help(L10n.text("Channel List"))
                .accessibilityLabel(L10n.text("Channel List"))
                .accessibilityIdentifier("player.channels")
        }
    }
}

extension View {
    /// The channel list, on a view that stays while the player's controls come and go, as the episodes sheet is.
    func playerChannelsSheet(isPresented: Binding<Bool>, channel: Channel, session: PlaybackSession) -> some View {
        modifier(PlayerSheetPresentation(isPresented: isPresented) { PlayerChannelsSheet(channel: channel, session: session).playerSheet() })
    }
}

/// The channels a group at a time, the playing one marked and scrolled to, with the lines above them. Half the screen
/// on a phone, so the picture stays in view.
struct PlayerChannelsSheet: View {
    let channel: Channel
    let session: PlaybackSession
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    static let symbol = "list.bullet.rectangle"

    /// A channel picked from a list of several, or one of several lines.
    @MainActor static func offered(for channel: Channel, session: PlaybackSession, in store: Store) -> Bool {
        #if os(iOS)
        // Live: the panel lists the playlist's channels (T468).
        if store.liveIDs.contains(channel.id) { return true }
        #endif
        return session.lines.count > 1
    }

    /// The channel playing now.
    private var playing: Channel { store.playing ?? channel }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(L10n.text("Lines"))
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } }
                }
        }
        .environment(\.glassControls, true)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #else
        .frame(minWidth: 520, idealWidth: 620, minHeight: 460, idealHeight: 560)
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            SourceStrip(items: session.lines.indices.map { .init(id: "\($0)", name: L10n.text("Line %@", "\($0 + 1)")) },
                        selection: "\(session.line)") { id in
                if let index = Int(id) { session.choose(line: index) }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent).scrollClipDisabled()
            .padding(.horizontal, -16)
            Spacer(minLength: 0)
        }
        .padding(16)
    }
}
#endif

#if os(iOS)
/// The iOS live channel list (T468): a panel over the right third of the player, as the TV rail. The left column
/// lists the channels — the playing one marked and scrolled to — the right one the groups; a tap on the picture's
/// other two thirds closes the panel without bringing the controls up.
struct PlayerChannelsPanel: View {
    let channel: Channel
    let session: PlaybackSession
    let close: () -> Void
    @Environment(Store.self) private var store
    /// The group the channels column shows: nil is the whole playlist.
    @State private var group: String?

    /// The channel playing now.
    private var playing: Channel { store.playing ?? channel }

    var body: some View {
        let groups = store.liveGroups
        let shown = group.flatMap { groups.contains($0) ? $0 : nil }
        let items = shown.map { name in store.liveAll.filter { $0.group == name } } ?? store.liveAll
        GeometryReader { geo in
            let portrait = geo.size.height > geo.size.width
            HStack(spacing: 0) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playing.name).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                        if portrait {
                            Text(L10n.text("Now Playing")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14).padding(.top, portrait ? 56 : 14).padding(.bottom, 8)
                    if session.lines.count > 1 {
                        SourceStrip(items: session.lines.indices.map { .init(id: "\($0)", name: L10n.text("Line %@", "\($0 + 1)")) },
                                    selection: "\(session.line)") { id in
                            if let index = Int(id) { session.choose(line: index) }
                        }
                        .padding(.bottom, 8)
                    }
                    HStack(spacing: 0) {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(items) { item in row(item) }
                                }
                                .padding(.horizontal, 8)
                            }
                            .onAppear { proxy.scrollTo(playing.id, anchor: .center) }
                        }
                        Rectangle().fill(Color.white.opacity(0.15)).frame(width: 1).padding(.vertical, 8)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                groupButton(nil, L10n.text("All"))
                                ForEach(groups, id: \.self) { name in
                                    groupButton(name, name.isEmpty ? L10n.text("Ungrouped") : name)
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                        .frame(width: portrait ? 84 : 88)
                    }
                }
                .frame(width: portrait ? geo.size.width * 0.64 : geo.size.width / 3)
                .background(Color(white: 0.08).opacity(0.92))
                // R28: swipe sideways in the list to change group (left: next, right: previous,
                // All included, wrapping), as on the channels page. The lists' vertical scrolling
                // is untouched: only a clearly sideways drag past the threshold steps a group.
                .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { value in
                    guard groups.count > 1, abs(value.translation.width) > 70,
                          abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                    group = Store.steppedLiveGroup(current: group, groups: groups,
                                                   delta: value.translation.width < 0 ? 1 : -1)
                })
            }
        }
        .ignoresSafeArea()
    }

    private func row(_ item: Channel) -> some View {
        let current = item.id == playing.id
        return Button {
            store.playing = item
            close()
        } label: {
            HStack(spacing: 8) {
                Circle().fill(Color.blue).frame(width: 6, height: 6).opacity(current ? 1 : 0)
                Text(item.name).lineLimit(1).font(.subheadline)
                    .foregroundStyle(current ? Color.blue : Color.white)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 9)
            .background(current ? Color.white.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.id)
    }

    private func groupButton(_ value: String?, _ label: String) -> some View {
        let current = group == value
        return Button { group = value } label: {
            Text(label).lineLimit(1).minimumScaleFactor(0.75).font(.caption)
                .foregroundStyle(current ? Color.blue : Color.white.opacity(0.85))
                .padding(.horizontal, 8).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(current ? Color.white.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif

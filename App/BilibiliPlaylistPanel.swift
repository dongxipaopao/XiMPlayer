import SwiftUI
import TVCore

#if os(iOS) || os(tvOS)
/// The Bilibili list that is playing, in a narrow panel (a fifth of the width) on the left of the full-screen player.
/// With a creator picked on the Subscriptions tab the list holds only their videos. Choosing a row plays it; the list
/// grows by a page when its end comes into view.
struct BilibiliPlaylistPanel: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @State private var videos: [Video] = []
    @State private var current = 0
    @State private var extending = false
    @State private var lastTouch = Date()
    @FocusState private var focus: String?
    /// Seconds without a press after which the panel closes by itself.
    private static let idleSeconds = 10.0
    #if os(tvOS)
    private static let rowSpacing = 2.0
    private static let listPadding = 0.0
    #else
    private static let rowSpacing = 2.0
    private static let listPadding = 20.0
    #endif

    private func reload() {
        guard let feed = store.bilibiliFeed else { return }
        videos = feed.videos
        current = feed.index
    }

    private func extend() {
        guard !extending, let feed = store.bilibiliFeed else { return }
        extending = true
        Task { @MainActor in
            await feed.extend()
            reload()
            extending = false
        }
    }

    private func row(_ index: Int, _ video: Video) -> some View {
        Button {
            lastTouch = Date()
            store.playBilibili(at: index)
            close()
        } label: {
            #if os(tvOS)
            BilibiliPlaylistRow(title: video.name, playing: index == current)
            #else
            HStack(alignment: .top, spacing: 6) {
                if index == current { Image(systemName: "play.fill") }
                Text(video.name).lineLimit(3).multilineTextAlignment(.leading)
            }
            .font(.caption2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6).padding(.horizontal, 8)
            .foregroundStyle(index == current ? Color.accentColor : Color.white)
            .contentShape(Rectangle())
            #endif
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #else
        .buttonStyle(BilibiliPlaylistRowStyle())
        #endif
        .focused($focus, equals: video.id)
        .id(video.id)
        .onAppear { if index >= videos.count - 3 { extend() } }
    }

    var body: some View {
        GeometryReader { screen in
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                            ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in row(index, video) }
                        }
                        .padding(.vertical, Self.listPadding)
                    }
                    .onAppear {
                        reload()
                        guard videos.indices.contains(current) else { return }
                        let id = videos[current].id
                        proxy.scrollTo(id, anchor: .center)
                        focus = id
                        // The lazy list may not have built the row yet: scroll and focus again once it has.
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            proxy.scrollTo(id, anchor: .center)
                            focus = id
                        }
                    }
                }
                #if os(tvOS)
                .frame(width: min(screen.size.width / 3, 620))
                .background(Color(red: 0.345, green: 0.345, blue: 0.37).opacity(0.92))
                .focusSection()
                #else
                .frame(width: screen.size.width / 5)
                .background(Color.black.opacity(0.75))
                #endif
                #if os(iOS)
                // A tap beside the panel puts it away.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                #else
                Spacer(minLength: 0)
                #endif
            }
        }
        #if os(tvOS)
        .ignoresSafeArea()
        .onMoveCommand { _ in lastTouch = Date() }
        .onExitCommand(perform: close)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Date().timeIntervalSince(lastTouch) >= Self.idleSeconds { close(); break }
            }
        }
        #endif
        .accessibilityIdentifier("bilibili.playlist")
    }
}

#if os(tvOS)
/// A row of the tvOS list, in the style of the music queue: 84 high, no corners, a thin dark line under it, the focused
/// row white with black text and the playing one marked with a triangle.
private struct BilibiliPlaylistRow: View {
    let title: String
    let playing: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if playing { Image(systemName: "play.fill").font(.system(size: 20)) }
            Text(title).font(.system(size: 26)).lineLimit(2).multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84, alignment: .leading)
        .padding(.horizontal, 22)
        .foregroundStyle(focused ? Color.black : playing ? Color.accentColor : Color.white)
        .background(focused ? Color(white: 0.94) : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(Color(white: 0.23)).frame(height: 2) }
    }
}

private struct BilibiliPlaylistRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
#endif

/// The Telegram channel's video feed (T559), in the same narrow panel on the left of the full-screen player. Choosing
/// a row plays it; the list grows by a page when its end comes into view.
struct TelegramFeedPanel: View {
    @Environment(Store.self) private var store
    let close: () -> Void
    @State private var posts: [TelegramSource.FeedPost] = []
    @State private var current = 0
    @State private var extending = false
    @State private var lastTouch = Date()
    @FocusState private var focus: Int?
    /// Seconds without a press after which the panel closes by itself.
    private static let idleSeconds = 10.0
    #if os(tvOS)
    private static let rowSpacing = 2.0
    private static let listPadding = 0.0
    #else
    private static let rowSpacing = 2.0
    private static let listPadding = 20.0
    #endif

    private func reload() {
        guard let feed = store.telegramFeed else { return }
        posts = feed.posts
        current = feed.index
    }

    private func extend() {
        guard !extending, let feed = store.telegramFeed else { return }
        extending = true
        Task { @MainActor in
            await feed.extend()
            reload()
            extending = false
        }
    }

    private func row(_ index: Int, _ post: TelegramSource.FeedPost) -> some View {
        Button {
            lastTouch = Date()
            store.playTelegram(at: index)
            close()
        } label: {
            #if os(tvOS)
            BilibiliPlaylistRow(title: post.title, playing: index == current)
            #else
            HStack(alignment: .top, spacing: 6) {
                if index == current { Image(systemName: "play.fill") }
                Text(post.title).lineLimit(3).multilineTextAlignment(.leading)
            }
            .font(.caption2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6).padding(.horizontal, 8)
            .foregroundStyle(index == current ? Color.accentColor : Color.white)
            .contentShape(Rectangle())
            #endif
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #else
        .buttonStyle(BilibiliPlaylistRowStyle())
        #endif
        .focused($focus, equals: post.id)
        .id(post.id)
        .onAppear { if index >= posts.count - 3 { extend() } }
    }

    var body: some View {
        GeometryReader { screen in
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                            ForEach(Array(posts.enumerated()), id: \.element.id) { index, post in row(index, post) }
                        }
                        .padding(.vertical, Self.listPadding)
                    }
                    .onAppear {
                        reload()
                        guard posts.indices.contains(current) else { return }
                        let id = posts[current].id
                        proxy.scrollTo(id, anchor: .center)
                        focus = id
                        // The lazy list may not have built the row yet: scroll and focus again once it has.
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            proxy.scrollTo(id, anchor: .center)
                            focus = id
                        }
                    }
                }
                #if os(tvOS)
                .frame(width: min(screen.size.width / 3, 620))
                .background(Color(red: 0.345, green: 0.345, blue: 0.37).opacity(0.92))
                .focusSection()
                #else
                .frame(width: screen.size.width / 5)
                .background(Color.black.opacity(0.75))
                #endif
                #if os(iOS)
                // A tap beside the panel puts it away.
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                #else
                Spacer(minLength: 0)
                #endif
            }
        }
        #if os(tvOS)
        .ignoresSafeArea()
        .onMoveCommand { _ in lastTouch = Date() }
        .onExitCommand(perform: close)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Date().timeIntervalSince(lastTouch) >= Self.idleSeconds { close(); break }
            }
        }
        #endif
        .accessibilityIdentifier("telegram.feed")
    }
}
#endif
